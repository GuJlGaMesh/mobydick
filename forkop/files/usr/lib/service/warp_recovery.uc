let fs = require("fs");
let common = require("core.common");
let exec = require("core.exec");
let constants = require("core.constants");
let library = require("core.library");
let netstat = require("core.netstat");
let uci = require("core.uci");
let connections = require("config.connections");
let checks = require("config.warp_recovery");
let amnezia = require("singbox.amnezia");
let singbox = require("singbox.constants");
let runtime = require("singbox.runtime");
let warp = require("singbox.warp");
let health = require("service.health");
let lock = require("service.lock");
let worker = require("service.worker");

const CHECK_INTERVAL = 60000;
const FAILURE_THRESHOLD = 3;
const FIRST_RETRY = 5 * 60000;
const MAX_RETRY = 60 * 60000;
const PROFILE_FIELDS = [ "id", "auth_token", "private_key" ];
const CONFIG_NAME = "forkop";

function spec() {
    return {
        name: "forkop-warp-recovery",
        command: [ constants.FORKOP_BIN, "warp_recovery_watch" ],
        env: { FORKOP_LIB: library.dir() },
        pid_file: "/var/run/forkop/warp-recovery.pid"
    };
}

function stop_worker() {
    let me = spec();
    if (fs.stat(me.pid_file) != null)
        worker.stop(me);
    warp.stop();
}

function sync_worker() {
    let tunnels = warp.ids();
    if (length(tunnels) == 0) {
        stop_worker();
        warp.remove_unused(tunnels);
        return;
    }
    if (warp.sync(tunnels)) {
        warp.remove_unused(tunnels);
        for (let id in tunnels)
            warp.clean_cache(id);
    }
    else
        exec.log("error", "Failed to start the isolated WARP services");
    let me = spec();
    if (!worker.running(me) && !worker.start(me))
        exec.log("warn", "Failed to start WARP automatic recovery");
}

function probe_command(target, url) {
    return [ "curl", "--disable", "--silent", "--globoff", "--max-time", "10", "--max-filesize", "1048576",
        "--location", "--max-redirs", "3", "--proto", "=http,https", "--proto-redir", "=http,https",
        "--proxy", "socks5h://" + target.inbound.listen + ":" + target.inbound.listen_port,
        "--proxy-user", warp.PROBE_USER + ":" + target.inbound.users[1].password,
        "--noproxy", "", "--output", "/dev/null", "--write-out", "%{http_code} %{size_download}", "--", url ];
}

function received_body(result) {
    let response = match(trim(result.stdout), /^2[0-9]{2} ([0-9]+)$/);
    return result.status == 0 && response != null && int(response[1]) > 0;
}

function probe(target) {
    let results = exec.capture_parallel(map(target.urls, (url) => probe_command(target, url)));
    // curl could not reach the local SOCKS listener, or is unavailable. There was no tunnel test.
    if (length(filter(results, (result) => result.status == 7 || result.status == 127)) > 0)
        return null;
    return map(results, received_body);
}

function observe(state, results, now) {
    if (results == null)
        return -1;
    state.failures = map(results, (ok, i) => ok ? 0 : (state.failures[i] ?? 0) + 1);
    if (length(filter(state.failures, (count) => count > 0)) == 0) {
        state.not_before = 0;
        state.retry = FIRST_RETRY;
    }
    if (now < state.not_before)
        return -1;
    for (let i = 0; i < length(state.failures); i++)
        if (state.failures[i] >= FAILURE_THRESHOLD)
            return i;
    return -1;
}

function profile_matches(tunnel, endpoint) {
    return endpoint?.profile != null && length(filter(PROFILE_FIELDS,
        (key) => endpoint.profile[key] != trim(common.option(tunnel, "warp_profile_" + key, "")))) == 0;
}

function active_targets(tunnels) {
    let result = [];
    for (let id in tunnels) {
        let tunnel = uci.get_all(CONFIG_NAME, id);
        let section = uci.get_all(CONFIG_NAME, tunnel?.section);
        if (!checks.enabled(tunnel) || !connections.is_connections_action(section?.action) || !common.bool_option(section, "enabled", true))
            continue;
        let path = warp.path(id);
        let text = fs.readfile(path);
        let config = common.parse_json(text);
        let endpoint = config?.endpoints?.[0];
        let inbound = config?.inbounds?.[0];
        if (inbound?.users?.[0]?.username != id || !profile_matches(tunnel, endpoint))
            continue;
        let urls = checks.check_urls(section, tunnel);
        if (length(urls) == 0 || length(urls) > checks.MAX_CHECK_URLS || length(filter(urls, checks.valid_check_url)) != length(urls))
            continue;
        push(result, { id, path, text, config, endpoint, inbound, urls, name: endpoint.tag });
    }
    return result;
}

function save_profile(id, profile, obfuscation) {
    uci.reset();
    let prefix = CONFIG_NAME + "." + id + ".";
    for (let key in PROFILE_FIELDS)
        if (!uci.set(prefix + "warp_profile_" + key, profile[key]))
            return false;
    for (let key in amnezia.ONE_SIDED_KEYS) {
        let option = "amnezia_" + key;
        if (obfuscation[option] != null ? !uci.set(prefix + option, obfuscation[option])
            : uci.exists(prefix + option) && !uci.delete(prefix + option))
            return false;
    }
    return uci.commit(CONFIG_NAME);
}

function with_lock(paths, action) {
    let owner = common.own_pid();
    if (!lock.acquire(paths.lock, owner))
        return false;
    let result = false;
    try { result = action(); }
    catch (e) { /* A rejected sing-box configuration may contain credentials. */ }
    lock.release(paths.lock, owner);
    return result;
}

function listening(inbound) {
    return netstat.proc_socket_listening(fs.readfile("/proc/net/tcp"), [ inbound.listen ], "" + inbound.listen_port);
}

function wait_for_replacement(id, inbound, previous_pid) {
    for (let i = 0; i < 20; i++) {
        let pid = warp.pid(id);
        if (pid > 0 && pid != previous_pid && listening(inbound))
            return true;
        sleep(1000);
    }
    return false;
}

// The backup stays until the saved UCI profile and the instance agree. The watcher can
// finish an interrupted trial by reading the saved profile, without reloading Forkop.
function settle(id) {
    let path = warp.path(id);
    let backup = fs.readfile(path + ".previous");
    if (backup == null)
        return true;

    uci.reset();
    let current = fs.readfile(path);
    let changed = current != backup &&
        !profile_matches(uci.get_all(CONFIG_NAME, id), common.parse_json(current)?.endpoints?.[0]);
    let pid = changed ? warp.pid(id) : 0;
    if (changed && !common.write_file_atomic(path, backup))
        return false;
    if (!warp.apply(id))
        return false;
    if (pid > 0 && !wait_for_replacement(id, common.parse_json(backup).inbounds[0], pid))
        return false;
    fs.unlink(path + ".previous");
    warp.clean_cache(id);
    return true;
}

function try_profile(paths, snapshot, target, candidate, verify_and_save) {
    return with_lock(paths, () => {
        if (snapshot.uci_text == null || fs.readfile(paths.config) != snapshot.uci_text ||
            fs.readfile(snapshot.path) != snapshot.main_config || fs.readfile(target.path) != target.text ||
            !health.sing_box_service_running() || fs.stat(target.path + ".previous") != null)
            return false;

        let text = sprintf("%J\n", candidate);
        runtime.check(text, 15000);
        let pid = warp.pid(target.id);
        if (!common.write_file_atomic(target.path + ".previous", target.text))
            return false;

        let saved = false;
        try {
            if (common.write_file_atomic(target.path, text) && warp.apply(target.id) &&
                wait_for_replacement(target.id, candidate.inbounds[0], pid))
                saved = verify_and_save();
        }
        catch (e) { /* Restore the previous profile below. */ }
        if (saved) {
            fs.unlink(target.path + ".previous");
            warp.clean_cache(target.id);
        }
        else if (!settle(target.id))
            exec.log("error", "Failed to restore the previous profile for WARP '" + target.name + "'; will retry");
        return saved;
    });
}

function recover(paths, snapshot, target) {
    let via_proxy = connections.download_via_proxy_enabled(snapshot.settings, "warp_profiles");
    let rule = filter(snapshot.config.route.rules, (rule) => rule.inbound == singbox.WARP_PROFILES_MIXED_INBOUND_TAG)[0];
    let proxy_section = connections.download_via_proxy_section(snapshot.settings, "warp_profiles");
    if (via_proxy != !!target.endpoint.profile.detour || (via_proxy &&
        rule?.outbound != singbox.outbound_tag(connections.section_display_name(proxy_section))))
        return false;
    let profile = runtime.warp_profile(snapshot.settings, 30000);
    if (profile.id == target.endpoint.profile.id)
        return false;
    let obfuscation = amnezia.generate_warp();
    let endpoint = { ...target.endpoint, profile: { ...target.endpoint.profile, ...profile },
        amnezia: amnezia.object(obfuscation, amnezia.ONE_SIDED_KEYS) };
    let access = target.inbound.users[0];
    let inbound = { ...target.inbound, users: [ access,
        { username: warp.PROBE_USER, password: warp.probe_password(access.password, profile.id) } ] };
    let cache_file = { ...target.config.experimental.cache_file, path: warp.cache_path(target.id, endpoint.profile) };
    if (cache_file.path == target.config.experimental.cache_file.path || inbound.users[1].password == target.inbound.users[1].password)
        return false;
    let candidate = { ...target.config, inbounds: [ inbound ], endpoints: [ endpoint ], experimental: { cache_file } };
    return try_profile(paths, snapshot, target, candidate, () => {
        let results = probe({ ...target, inbound });
        return results != null && index(results, false) < 0 && fs.readfile(paths.config) == snapshot.uci_text &&
            save_profile(target.id, profile, obfuscation);
    });
}

function check(paths, states) {
    if (lock.held(paths.lock) || !health.sing_box_service_running())
        return states;

    let tunnels = warp.ids();
    let ready = [];
    if (length(tunnels) > 0 && !with_lock(paths, () => {
        for (let id in tunnels) {
            if (fs.stat(warp.path(id) + ".previous") == null)
                warp.clean_cache(id);
            else if (!settle(id))
                continue;
            push(ready, id);
        }
        return true;
    }))
        return states;
    let uci_text = fs.readfile(paths.config);
    uci.reset();
    let settings = uci.get_all(CONFIG_NAME, "settings") ?? {};
    let path = singbox.config_path(settings);
    let main_config = fs.readfile(path);
    let config = common.parse_json(main_config);
    if (config == null)
        return states;

    let current = {};
    for (let target in active_targets(ready)) {
        let signature = sprintf("%J", [ target.endpoint.tag, target.endpoint.profile.id, target.urls ]);
        let state = states[target.id]?.signature == signature ? states[target.id]
            : { signature, failures: [], not_before: 0, retry: FIRST_RETRY };
        current[target.id] = state;
        let results = listening(target.inbound) ? probe(target) : null;
        if (lock.held(paths.lock) || fs.readfile(path) != main_config ||
            fs.readfile(paths.config) != uci_text || fs.readfile(target.path) != target.text)
            return states;
        let failed = observe(state, results, common.monotonic_ms());
        if (failed < 0)
            continue;

        let host = checks.check_host(target.urls[failed]);
        exec.log("warn", "WARP '" + target.name + "' could not load data from " + host + "; requesting a new profile");
        let recovered = false;
        try {
            recovered = recover(paths, { uci_text, settings, path, main_config, config }, target);
        }
        catch (e) {
            // Profile registration already logs its own failure. Do not log profile data here.
        }
        state.not_before = common.monotonic_ms() + state.retry;
        state.retry = min(2 * state.retry, MAX_RETRY);
        if (recovered)
            exec.log("info", "WARP '" + target.name + "' recovered and the verified profile was saved");
        else
            exec.log("warn", "WARP '" + target.name + "' recovery could not verify and save a new profile; will retry later");
        // The next tunnel needs a fresh snapshot of the saved profiles.
        return { ...states, ...current };
    }
    return current;
}

function monitor() {
    if (!worker.announce(spec()))
        return 1;
    let paths = require("service.lifecycle").paths;
    let states = {};
    while (true) {
        states = check(paths, states);
        sleep(CHECK_INTERVAL);
    }
}

return { sync_worker, stop_worker, monitor, active_targets, probe_command, received_body, observe, recover, settle };
