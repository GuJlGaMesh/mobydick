let fs = require("fs");
let common = require("core.common");
let connections = require("config.connections");

// A full 512 KiB transfer gives a stable throughput reading: at half that size the top node
// changes from round to round on TCP slow start alone, and the confirmation never matches.
const SAMPLE_BYTES = 512 * 1024;
const DEFAULT_URL = "https://speed.cloudflare.com/__down?bytes=" + SAMPLE_BYTES;
const MIN_INTERVAL_SECONDS = 60;
let paths = { plan: "/var/run/forkop/urltest-download/plan.json" };

function enabled(section, id) {
    return connections.urltest_check_mode(section, id) == "download";
}

function test_url(section, id) {
    return trim(connections.urltest_download_url(section, id)) || DEFAULT_URL;
}

function read_plan(text) {
    return common.array_or_empty(common.parse_json(text ?? fs.readfile(paths.plan)));
}

// The worker wakes up every second, so the plan is read and serialized again only when the
// file changes: re-doing it on every wakeup churns the allocator for nothing.
let plan_cache = { inode: null, mtime: null, ctime: null, size: null, text: null, tests: null, signatures: null };

function cached_plan() {
    let path = paths.plan;
    let stat = fs.stat(path);
    if (stat == null) {
        plan_cache = { inode: null, mtime: null, ctime: null, size: null, text: null, tests: null, signatures: null };
        return plan_cache;
    }
    if (plan_cache.inode != stat.inode || plan_cache.mtime != stat.mtime ||
        plan_cache.ctime != stat.ctime || plan_cache.size != stat.size) {
        let text = fs.readfile(path);
        let tests = text == null ? null : read_plan(text);
        plan_cache = { inode: stat.inode, mtime: stat.mtime, ctime: stat.ctime, size: stat.size,
            text, tests, signatures: tests == null ? null : map(tests, (test) => sprintf("%J", test)) };
    }
    return plan_cache;
}

function group_file(id, name) {
    return type(id) == "string" && match(id, /^[a-zA-Z0-9_-]+$/)
        ? common.parent_dir(paths.plan) + "/" + id + "." + name : null;
}

function write_plan(tests) {
    let previous = fs.readfile(paths.plan);
    let text = length(tests) > 0 ? sprintf("%J\n", tests) : null;
    if (previous == text)
        return true;
    if (text == null) {
        if (!fs.unlink(paths.plan))
            return false;
    }
    else {
        let directory = common.parent_dir(paths.plan);
        if (fs.lstat(directory) == null &&
            !(common.ensure_dir(common.parent_dir(directory)) && fs.mkdir(directory, 0700)))
            return false;
        if (!common.write_file_atomic(paths.plan, text))
            return false;
    }
    let keep = {};
    for (let test in tests)
        keep[test.id] = sprintf("%J", test);
    for (let test in read_plan(previous ?? "")) {
        let status = group_file(test.id, "status");
        if (status != null && keep[test.id] != sprintf("%J", test)) {
            fs.unlink(status);
            fs.unlink(group_file(test.id, "request"));
        }
    }
    return true;
}

function planned_group(tag) {
    let result = filter(read_plan(), (test) => test.tag == tag && group_file(test.id, "status") != null)[0];
    if (result == null)
        die("Apply the settings to enable download checks for this group");
    return result;
}

function save_status(test, status) {
    let path = group_file(test.id, "status");
    if (path == null)
        return false;
    return common.write_file_atomic(path, sprintf("%J\n", { group: test.tag, ...status }));
}

// The measured pool and its rolling history, kept beside the plan and status of the group.
function load_pool(id) {
    let pool = common.read_json_file(group_file(id, "pool"));
    return type(pool) == "object" ? pool : {};
}

// The pool state is derived and small by construction (twelve samples per node, no entries for
// nodes the subscription dropped), but this is the hard ceiling regardless of the subscription:
// past it only the nodes the pool keeps retain their history.
const POOL_MAX_BYTES = 256 * 1024;

function save_pool(id, pool) {
    let path = group_file(id, "pool");
    if (path == null)
        return false;
    let text = sprintf("%J\n", pool);
    if (length(text) > POOL_MAX_BYTES) {
        let keep = {};
        let nodes = common.array_or_empty(pool.nodes);
        for (let tag in nodes)
            keep[tag] = true;
        let history = type(pool.history) == "object" ? pool.history : {};
        for (let tag in keys(history)) {
            if (keep[tag] != true)
                delete pool.history[tag];
        }
        text = sprintf("%J\n", pool);
    }
    return common.write_file_atomic(path, text);
}

return { paths, enabled, test_url, group_file, read_plan, cached_plan, write_plan, planned_group, save_status, load_pool, save_pool, SAMPLE_BYTES, MIN_INTERVAL_SECONDS };
