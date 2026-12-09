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
let health = require("service.health");
let lock = require("service.lock");
let worker = require("service.worker");

const CHECK_INTERVAL = 60000;
// How often this worker starts the short-lived process that runs the download rounds. A round
// that is already running holds its lock, so the later starts leave at once.
const DOWNLOAD_SPAWN_MS = 30000;
const MONITOR_INTERVAL_MS = 1000;
const DOWNLOAD_PLAN = "/var/run/forkop/urltest-download/plan.json";
const FAILURE_THRESHOLD = 3;
const FIRST_RETRY = 5 * 60000;
const MAX_RETRY = 60 * 60000;
const PROFILE_FIELDS = [ "id", "auth_token", "private_key" ];
const CONFIG_NAME = "forkop";

// The sing-box config changes only when the settings are applied; caching its parsed copy by
// stat keeps the per-minute check from parsing the whole file every time.
let config_cache = { inode: null, mtime: null, ctime: null, size: null, text: null, config: null };

function cached_config(path) {
    let stat = fs.stat(path);
    if (stat == null)
        return null;
    if (config_cache.inode != stat.inode || config_cache.mtime != stat.mtime ||
        config_cache.ctime != stat.ctime || config_cache.size != stat.size) {
        let text = fs.readfile(path);
        config_cache = { inode: stat.inode, mtime: stat.mtime, ctime: stat.ctime, size: stat.size,
            text, config: text == null ? null : common.parse_json(text) };
    }
    return config_cache;
}

// The parent only notices a new connection when it starts the check process, so the shortest
// reaction interval the plan asks for sets the spawn pace. Clamped so a typo cannot spin the router.
function download_spawn_ms() {
    let plan = common.parse_json(fs.readfile(DOWNLOAD_PLAN) ?? "");
    let result = DOWNLOAD_SPAWN_MS;
    for (let test in common.array_or_empty(plan)) {
        let seconds = int(test.reaction_interval ?? 0);
        if (seconds > 0)
            result = min(result, seconds * 1000);
    }
    return max(5000, min(60000, result));
}

function spec() {
    return {
        name: "forkop-warp-recovery",
        command: [ constants.FORKOP_BIN, "warp_recovery_watch" ],
        env: { FORKOP_LIB: library.dir() },
        pid_file: "/var/run/forkop/warp-recovery.pid"
    };
}

function configured_inbound(config) {
    return filter(config?.inbounds ?? [], (inbound) => inbound.tag == singbox.WARP_CHECK_INBOUND_TAG)[0];
}

function stop_worker() {
    let me = spec();
    if (fs.stat(me.pid_file) != null)
        worker.stop(me);
}

function sync_worker() {
    let path = singbox.config_path(uci.get_all(CONFIG_NAME, "settings"));
    if (!configured_inbound(common.read_json_file(path))) {
        stop_worker();
        return;
    }
    let me = spec();
    if (!worker.running(me) && !worker.start(me))
        exec.log("warn", "Failed to start Forkop connection checks");
}

function probe_command(target, url) {
    return [ "curl", "--disable", "--silent", "--globoff", "--max-time", "10", "--max-filesize", "1048576",
        "--location", "--max-redirs", "3", "--proto", "=http,https", "--proto-redir", "=http,https",
        "--proxy", "socks5h://" + singbox.SERVICE_MIXED_INBOUND_ADDRESS + ":" + singbox.WARP_CHECK_INBOUND_PORT,
        "--proxy-user", target.id + ":" + checks.check_password(target.endpoint.profile.id),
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

function active_targets(config) {
    let result = [];
    for (let rule in config?.route?.rules ?? []) {
        if (rule.inbound != singbox.WARP_CHECK_INBOUND_TAG || rule.action != "route")
            continue;
        let id = rule.auth_user;
        if (index(id ?? "", "urltest@") == 0)
            continue;
        let tunnel = uci.get_all(CONFIG_NAME, id);
        let section = uci.get_all(CONFIG_NAME, tunnel?.section);
        if (!checks.enabled(tunnel) || !connections.is_connections_action(section?.action) || !common.bool_option(section, "enabled", true))
            continue;
        let endpoint = filter(config.endpoints, (item) => item.tag == rule.outbound && item.type == "warp")[0];
        if (endpoint?.profile == null || length(filter(PROFILE_FIELDS,
            (key) => endpoint.profile[key] != trim(common.option(tunnel, "warp_profile_" + key, "")))) > 0)
            continue;
        let urls = checks.check_urls(section, tunnel);
        if (length(urls) == 0 || length(urls) > checks.MAX_CHECK_URLS || length(filter(urls, checks.valid_check_url)) != length(urls))
            continue;
        push(result, { id, endpoint, urls, name: connections.section_display_name(section) + "/" + tunnel.name });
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

function recover(lifecycle, snapshot, target) {
    let section = connections.download_via_proxy_section(snapshot.settings, "warp_profiles");
    let detour = section == "" ? "" : singbox.outbound_tag(connections.section_display_name(section));
    if (detour != (target.endpoint.profile.detour ?? ""))
        return false;
    let profile = runtime.warp_profile(snapshot.settings, 30000);
    if (profile.id == target.endpoint.profile.id)
        return false;
    let obfuscation = amnezia.generate_warp();
    let candidate = { ...target.endpoint, profile: { ...target.endpoint.profile, ...profile },
        amnezia: amnezia.object(obfuscation, amnezia.ONE_SIDED_KEYS) };
    snapshot.config.endpoints = map(snapshot.config.endpoints, (item) => item.tag == target.endpoint.tag ? candidate : item);
    let inbound = configured_inbound(snapshot.config);
    inbound.users = map(inbound.users, (user) => user.username == target.id
        ? { ...user, password: checks.check_password(profile.id) } : user);
    return lifecycle.try_warp_config(snapshot, sprintf("%J\n", snapshot.config), () => {
        let results = probe({ ...target, endpoint: candidate });
        return results != null && index(results, false) < 0 && fs.readfile(lifecycle.paths.config) == snapshot.uci_text &&
            save_profile(target.id, profile, obfuscation);
    });
}

function check(lifecycle, states) {
    if (lock.held(lifecycle.paths.lock) || !health.sing_box_service_running())
        return states;

    let uci_text = fs.readfile(lifecycle.paths.config);
    uci.reset();
    let settings = uci.get_all(CONFIG_NAME, "settings") ?? {};
    let path = singbox.config_path(settings);
    let cache = cached_config(path);
    let previous = cache?.text;
    let config = cache?.config;
    if (!configured_inbound(config))
        return {};
    // Without an enabled WARP tunnel there is nothing to recover: skip the socket probe and the
    // whole per-minute work. The download checks in this worker run regardless.
    let targets = active_targets(config);
    if (length(targets) == 0)
        return {};
    if (!netstat.proc_socket_listening(fs.readfile("/proc/net/tcp"), [ singbox.SERVICE_MIXED_INBOUND_ADDRESS ],
        "" + singbox.WARP_CHECK_INBOUND_PORT))
        return states;

    let current = {};
    for (let target in targets) {
        let signature = sprintf("%J", [ target.endpoint.tag, target.endpoint.profile.id, target.urls ]);
        let state = states[target.id]?.signature == signature ? states[target.id]
            : { signature, failures: [], not_before: 0, retry: FIRST_RETRY };
        current[target.id] = state;
        let results = probe(target);
        if (lock.held(lifecycle.paths.lock) || fs.readfile(path) != previous || fs.readfile(lifecycle.paths.config) != uci_text)
            return states;
        let failed = observe(state, results, common.monotonic_ms());
        if (failed < 0)
            continue;

        let host = checks.check_host(target.urls[failed]);
        exec.log("warn", "WARP '" + target.name + "' could not load data from " + host + "; requesting a new profile");
        let recovered = false;
        try {
            // recover() patches the config it is given, so it gets its own copy and the cached
            // one stays exactly what the file holds.
            recovered = recover(lifecycle, { uci_text, settings, path, previous, config: common.parse_json(previous) }, target);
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
        // The next tunnel needs to see the core and configuration after this attempt.
        return { ...states, ...current };
    }
    return current;
}

function monitor() {
    if (!worker.announce(spec()))
        return 1;
    let lifecycle = require("service.lifecycle");
    if (fs.stat(lifecycle.paths.warp_trial) != null)
        exec.background([ constants.FORKOP_SERVICE_INIT, "reload", "warp_recovery_interrupted" ]);
    let states = {};
    let next_recovery = common.monotonic_ms() + CHECK_INTERVAL;
    let next_downloads = 0;
    let spawn_ms = download_spawn_ms();
    while (true) {
        let now = common.monotonic_ms();
        if (now >= next_downloads) {
            next_downloads = now + spawn_ms;
            // The transfers run in a process of their own, so the heap a round allocates is
            // returned on exit instead of staying here and growing this worker over days.
            if (fs.stat(DOWNLOAD_PLAN) != null &&
                !exec.background([ constants.FORKOP_BIN, "download_check" ]))
                exec.log("warn", "Failed to start the download check");
        }
        if (now >= next_recovery) {
            next_recovery = now + CHECK_INTERVAL;
            states = check(lifecycle, states);
        }
        sleep(MONITOR_INTERVAL_MS);
    }
}

return { sync_worker, stop_worker, monitor, active_targets, probe_command, received_body, observe, recover };
