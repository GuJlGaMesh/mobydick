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
const SWITCH_AFTER = 2;

function probe_command(member, test_url) {
    return [ "curl", "--disable", "--silent", "--globoff", "--max-time", "10",
        "--max-filesize", "" + SAMPLE_BYTES, "--range", "0-" + (SAMPLE_BYTES - 1),
        "--location", "--max-redirs", "3", "--proto", "=http,https", "--proto-redir", "=http,https",
        "--proxy", "socks5h://" + constants.SERVICE_MIXED_INBOUND_ADDRESS + ":" + constants.WARP_CHECK_INBOUND_PORT,
        "--proxy-user", member.user + ":" + member.password, "--noproxy", "", "--output", "/dev/null",
        "--write-out", "%{http_code} %{size_download} %{speed_download}", "--", test_url ];
}

// Bytes per second, zero on a failed transfer, null when the local probe could not run.
function rate(result) {
    if (result.status == 7 || result.status == 127)
        return null;
    let value = match(trim(result.output), /^(200|206) ([0-9]+) ([0-9]+)$/);
    return result.status == 0 && value != null && int(value[2]) == SAMPLE_BYTES ? int(value[3]) : 0;
}

function choose(state, selected, vless, warp) {
    if (vless == null || warp == null || vless == 0 || warp == 0) {
        state.streak = 0;
        if (vless == null || warp == null || vless == warp)
            return "";
        let available = warp > 0 ? "warp" : "vless";
        return available != selected ? available : "";
    }

    // Require a 25% lead to switch to WARP. A smaller lead keeps the current WARP
    // until it falls below 10%, so modest variation doesn't toggle the route.
    let wanted = warp * 100 >= vless * (selected == "warp" ? 110 : 125) ? "warp" : "vless";
    state.streak = wanted == selected ? 0 : min(SWITCH_AFTER, (state.streak ?? 0) + 1);
    return state.streak >= SWITCH_AFTER ? wanted : "";
}

function selected_into(api, path, test) {
    let response = clash.exchange(api, "GET", path, { seconds: 3 });
    let current = response?.status == 200 ? common.parse_json(response.body) : null;
    if (current?.type != "Selector" || length(current.all ?? []) != 2 ||
        index(current.all, test.vless.tag) < 0 || index(current.all, test.warp.tag) < 0)
        return "";
    if (current.now == test.vless.tag)
        return "vless";
    return current.now == test.warp.tag ? "warp" : "";
}

function switch_to(paths, snapshot, api, path, test, selected, wanted) {
    let owner = common.own_pid();
    if (!lock.acquire(paths.lock, owner))
        return false;

    let switched = false;
    try {
        if (fs.readfile(download_test.paths.plan) == snapshot.plan &&
            fs.readfile(paths.config) == snapshot.uci &&
            fs.readfile(snapshot.path) == snapshot.config && health.sing_box_service_running() &&
            selected_into(api, path, test) == selected) {
            let reply = clash.exchange(api, "PUT", path, {
                seconds: 3, body: sprintf("%J", { name: test[wanted].tag })
            });
            switched = reply?.status >= 200 && reply?.status < 300;
        }
    }
    catch (e) { /* The next check can retry after a local controller failure. */ }
    lock.release(paths.lock, owner);
    return switched;
}

function check(paths, states) {
    let text = fs.readfile(download_test.paths.plan);
    let tests = common.parse_json(text);
    if (type(tests) != "array" || length(tests) == 0)
        return {};
    if (lock.held(paths.lock) || !health.sing_box_service_running())
        return states;

    let current = {};
    let due = [];
    let now = common.monotonic_ms();
    for (let test in tests) {
        let signature = sprintf("%J", test);
        let previous = states[test.tag];
        let state = previous?.signature == signature ? previous : { signature, next: 0, stagger: false };
        current[test.tag] = state;
        if (now >= state.next)
            push(due, test);
    }
    if (length(due) == 0)
        return current;

    let stored = fs.readfile(paths.config);
    uci.reset();
    let path = constants.config_path(uci.get_all("forkop", "settings"));
    let snapshot = { plan: text, uci: stored, path, config: fs.readfile(path) };
    let api = clash.controller();
    for (let test in due) {
        if (lock.held(paths.lock) || fs.readfile(download_test.paths.plan) != text || fs.readfile(path) != snapshot.config)
            break;
        let state = current[test.tag];
        state.next = common.monotonic_ms() + test.interval * 1000;
        let proxy = "/proxies/" + url.percent_encode(test.tag);
        let selected = selected_into(api, proxy, test);
        if (selected == "") {
            state.streak = 0;
            continue;
        }
        if (selected != state.selected) {
            state.streak = 0;
            state.selected = selected;
        }

        // Alternate probe order and run one at a time, so they don't compete for the uplink.
        let first = state.stagger ? "warp" : "vless";
        let second = state.stagger ? "vless" : "warp";
        state.stagger = !state.stagger;
        let rates = {};
        rates[first] = rate(exec.combined(probe_command(test[first], test.url), 11000));
        rates[second] = rate(exec.combined(probe_command(test[second], test.url), 11000));
        let wanted = choose(state, selected, rates.vless, rates.warp);
        if (wanted != "" && switch_to(paths, snapshot, api, proxy, test, selected, wanted)) {
            state.selected = wanted;
            state.streak = 0;
            exec.log("info", sprintf("URLTest '%s' selected %s (VLESS %d KiB/s, WARP %d KiB/s)",
                test.tag, uc(wanted), int(rates.vless / 1024), int(rates.warp / 1024)));
        }
    }
    return current;
}

return { check, probe_command, rate, choose };
