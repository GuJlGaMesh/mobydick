let fs = require("fs");
let common = require("core.common");
let connections = require("config.connections");

// 256 KiB fetched within the probe timeout keeps the "does it actually stream" bar at
// roughly 51 KiB/s while halving the traffic every download check spends through the nodes.
const SAMPLE_BYTES = 256 * 1024;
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

return { paths, enabled, test_url, group_file, read_plan, write_plan, planned_group, save_status, SAMPLE_BYTES, MIN_INTERVAL_SECONDS };
